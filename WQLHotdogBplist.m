#import "WQLHotdogBplist.h"
#import <string.h>

#pragma mark - 小工具

static uint64_t wqbp_be(const uint8_t *p, NSUInteger n)
{
    uint64_t v = 0;
    for (NSUInteger i = 0; i < n; i++) v = (v << 8) | p[i];
    return v;
}

static void wqbp_write_be(uint8_t *p, NSUInteger n, uint64_t v)
{
    for (NSUInteger i = 0; i < n; i++) {
        p[n - 1 - i] = (uint8_t)(v & 0xFF);
        v >>= 8;
    }
}

typedef struct {
    const uint8_t *p;
    NSUInteger len;
    uint8_t offSize;
    uint8_t refSize;
    uint64_t numObjects;
    uint64_t top;
    uint64_t offTab;
} wqbp_info;

static BOOL wqbp_parse(NSData *bm, wqbp_info *info)
{
    if (![bm isKindOfClass:NSData.class]) return NO;
    if (bm.length < 40) return NO;
    const uint8_t *p = bm.bytes;
    NSUInteger n = bm.length;
    if (memcmp(p, "bplist00", 8) != 0) return NO;

    uint8_t offSize = p[n - 26];
    uint8_t refSize = p[n - 25];
    uint64_t numObjects = wqbp_be(p + n - 24, 8);
    uint64_t top = wqbp_be(p + n - 16, 8);
    uint64_t offTab = wqbp_be(p + n - 8, 8);

    if (offSize < 1 || offSize > 8 || refSize < 1 || refSize > 8) return NO;
    if (numObjects == 0 || numObjects > 1000000) return NO;
    if (offTab < 8 || offTab >= n) return NO;
    if (offTab + numObjects * (uint64_t)offSize > (uint64_t)n) return NO;
    if (top >= numObjects) return NO;

    info->p = p;
    info->len = n;
    info->offSize = offSize;
    info->refSize = refSize;
    info->numObjects = numObjects;
    info->top = top;
    info->offTab = offTab;
    return YES;
}

static uint64_t wqbp_offset(const wqbp_info *info, uint64_t idx)
{
    return wqbp_be(info->p + info->offTab + idx * info->offSize, info->offSize);
}

static uint64_t wqbp_ref(const wqbp_info *info, NSUInteger pos)
{
    return wqbp_be(info->p + pos, info->refSize);
}

/// 容器/字符串的"长度"：low nibble 0xF 时后面跟一个 int 对象
static BOOL wqbp_count(const wqbp_info *info, uint64_t off, NSUInteger *outCount, NSUInteger *outHdr)
{
    if (off >= info->len) return NO;
    uint8_t marker = info->p[off];
    NSUInteger nib = marker & 0x0F;
    NSUInteger hdr = 1;
    if (nib != 0x0F) {
        *outCount = nib;
        *outHdr = hdr;
        return YES;
    }
    if (off + 2 > info->len) return NO;
    uint8_t im = info->p[off + 1];
    if ((im & 0xF0) != 0x10) return NO;
    NSUInteger sz = (NSUInteger)1 << (im & 0x0F);
    if (sz > 8 || off + 2 + sz > info->len) return NO;
    *outCount = (NSUInteger)wqbp_be(info->p + off + 2, sz);
    *outHdr = 2 + sz;
    return YES;
}

/// 整型对象的数值（只认 0x10..0x13）
static BOOL wqbp_int(const wqbp_info *info, uint64_t idx, uint64_t *outValue)
{
    if (idx >= info->numObjects) return NO;
    uint64_t off = wqbp_offset(info, idx);
    if (off >= info->len) return NO;
    uint8_t marker = info->p[off];
    if ((marker & 0xF0) != 0x10) return NO;
    NSUInteger sz = (NSUInteger)1 << (marker & 0x0F);
    if (sz > 8 || off + 1 + sz > info->len) return NO;
    *outValue = wqbp_be(info->p + off + 1, sz);
    return YES;
}

/// 字符串对象 → NSData（0x5 ASCII / 0x6 UTF-16BE）
static NSData *wqbp_string(const wqbp_info *info, uint64_t idx)
{
    if (idx >= info->numObjects) return nil;
    uint64_t off = wqbp_offset(info, idx);
    if (off >= info->len) return nil;
    uint8_t marker = info->p[off];
    uint8_t type = marker & 0xF0;
    if (type != 0x50 && type != 0x60) return nil;

    NSUInteger count = 0, hdr = 0;
    if (!wqbp_count(info, off, &count, &hdr)) return nil;
    NSUInteger bytes = (type == 0x50) ? count : count * 2;
    if (off + hdr + bytes > info->len) return nil;
    return [NSData dataWithBytes:info->p + off + hdr length:bytes];
}

/// ASCII 字符串 → bplist 对象字节（0x5X / 0x5F + int）
static NSData *wqbp_ascii_object(NSString *s)
{
    const char *u = s.UTF8String;
    if (!u) return nil;
    NSUInteger len = strlen(u);
    NSMutableData *d = [NSMutableData data];
    if (len < 15) {
        uint8_t m = (uint8_t)(0x50 | len);
        [d appendBytes:&m length:1];
    } else if (len < 256) {
        uint8_t m = 0x5F, t = 0x10, l = (uint8_t)len;
        [d appendBytes:&m length:1];
        [d appendBytes:&t length:1];
        [d appendBytes:&l length:1];
    } else if (len < 65536) {
        uint8_t m = 0x5F, t = 0x11, hi = (uint8_t)(len >> 8), lo = (uint8_t)(len & 0xFF);
        [d appendBytes:&m length:1];
        [d appendBytes:&t length:1];
        [d appendBytes:&hi length:1];
        [d appendBytes:&lo length:1];
    } else {
        return nil;
    }
    [d appendBytes:u length:len];
    return d;
}

#pragma mark - 定位 0x2070

typedef struct {
    BOOL found;
    uint64_t dictOff;       // 顶层 dict 起始
    NSUInteger dictHdr;     // dict 头部长度
    NSUInteger count;       // 条目数
    NSUInteger entry;       // 命中条目序号
    uint64_t valueRef;      // 命中的 value 对象索引
} wqbp_hit;

static BOOL wqbp_find(NSData *bm, wqbp_info *info, uint32_t key, wqbp_hit *hit)
{
    if (!wqbp_parse(bm, info)) return NO;
    uint64_t off = wqbp_offset(info, info->top);
    if (off >= info->len) return NO;
    if ((info->p[off] & 0xF0) != 0xD0) return NO;

    NSUInteger count = 0, hdr = 0;
    if (!wqbp_count(info, off, &count, &hdr)) return NO;
    if (count == 0 || count > 4096) return NO;

    NSUInteger keysPos = (NSUInteger)off + hdr;
    NSUInteger valsPos = keysPos + count * info->refSize;
    if (valsPos + count * info->refSize > info->len) return NO;

    for (NSUInteger i = 0; i < count; i++) {
        uint64_t kref = wqbp_ref(info, keysPos + i * info->refSize);
        uint64_t kv = 0;
        if (!wqbp_int(info, kref, &kv)) continue;
        if (kv != (uint64_t)key) continue;

        hit->found = YES;
        hit->dictOff = off;
        hit->dictHdr = hdr;
        hit->count = count;
        hit->entry = i;
        hit->valueRef = wqbp_ref(info, valsPos + i * info->refSize);
        return YES;
    }
    return NO;
}

#pragma mark - 实现

@implementation WQLHotdogBplist

+ (NSData *)recordForKey:(uint32_t)key inBookmark:(NSData *)bm
{
    wqbp_info info;
    wqbp_hit hit;
    if (!wqbp_find(bm, &info, key, &hit)) return nil;
    return wqbp_string(&info, hit.valueRef);
}

+ (NSData *)bookmark:(NSData *)bm settingKey:(uint32_t)key toASCII:(NSString *)value
{
    wqbp_info info;
    wqbp_hit hit;
    if (!wqbp_find(bm, &info, key, &hit)) return nil;
    if (!value.length) return nil;

    NSData *newObj = wqbp_ascii_object(value);
    if (!newObj.length) return nil;

    uint64_t newIdx = info.numObjects;
    // 不扩 objectRefSize：索引放不下就放弃（调用方回退 plain / 报错）
    if (info.refSize < 8 && newIdx >= (1ULL << (8 * (uint64_t)info.refSize))) return nil;

    NSUInteger objEnd = (NSUInteger)info.offTab;
    if (objEnd + newObj.length > info.len + newObj.length) return nil;

    NSMutableData *out = [NSMutableData dataWithBytes:info.p length:objEnd];
    NSUInteger newOff = objEnd;
    [out appendData:newObj];

    // 旧 offset 表 + 新对象 offset
    for (uint64_t i = 0; i < info.numObjects; i++) {
        uint8_t buf[8] = {0};
        wqbp_write_be(buf, info.offSize, wqbp_offset(&info, i));
        [out appendBytes:buf length:info.offSize];
    }
    {
        uint8_t buf[8] = {0};
        wqbp_write_be(buf, info.offSize, newOff);
        [out appendBytes:buf length:info.offSize];
    }

    uint64_t newOffTab = (uint64_t)out.length;

    // trailer：6 空字节 + offSize + refSize + numObjects + top + offsetTableOffset
    uint8_t trailer[32] = {0};
    trailer[6] = info.offSize;
    trailer[7] = info.refSize;
    wqbp_write_be(trailer + 8, 8, info.numObjects + 1);
    wqbp_write_be(trailer + 16, 8, info.top);
    wqbp_write_be(trailer + 24, 8, newOffTab);
    [out appendBytes:trailer length:32];

    // 回写 dict 里命中的 value 引用
    NSUInteger refPos = (NSUInteger)hit.dictOff + hit.dictHdr
                      + hit.count * info.refSize
                      + hit.entry * info.refSize;
    if (refPos + info.refSize > objEnd) return nil;
    wqbp_write_be((uint8_t *)out.mutableBytes + refPos, info.refSize, newIdx);

    return out;
}

@end