#import "WQLZip.h"
#import <stdio.h>
#import <stdlib.h>
#import <string.h>

static uint32_t gCRCTable[256];
static BOOL gCRCReady = NO;

static void wql_crc_init(void) {
    if (gCRCReady) return;
    for (uint32_t i = 0; i < 256; i++) {
        uint32_t c = i;
        for (int k = 0; k < 8; k++) {
            c = (c & 1) ? (0xEDB88320u ^ (c >> 1)) : (c >> 1);
        }
        gCRCTable[i] = c;
    }
    gCRCReady = YES;
}

static void wql_put16(NSMutableData *d, uint16_t v) {
    uint8_t b[2] = { (uint8_t)(v & 0xFF), (uint8_t)((v >> 8) & 0xFF) };
    [d appendBytes:b length:2];
}

static void wql_put32(NSMutableData *d, uint32_t v) {
    uint8_t b[4] = { (uint8_t)(v & 0xFF), (uint8_t)((v >> 8) & 0xFF),
                     (uint8_t)((v >> 16) & 0xFF), (uint8_t)((v >> 24) & 0xFF) };
    [d appendBytes:b length:4];
}

/// 只读一遍文件算 CRC 和体积，全程 1MB 缓冲，内存占用与文件大小无关。
static BOOL wql_crc_file(const char *path, uint64_t *sizeOut, uint32_t *crcOut) {
    wql_crc_init();
    FILE *f = fopen(path, "rb");
    if (!f) return NO;
    uint8_t *buf = malloc(1u << 20);
    if (!buf) { fclose(f); return NO; }

    uint32_t c = 0xFFFFFFFFu;
    uint64_t total = 0;
    size_t n = 0;
    while ((n = fread(buf, 1, 1u << 20, f)) > 0) {
        for (size_t i = 0; i < n; i++) {
            c = gCRCTable[(c ^ buf[i]) & 0xFF] ^ (c >> 8);
        }
        total += n;
    }
    free(buf);
    fclose(f);

    if (sizeOut) *sizeOut = total;
    if (crcOut) *crcOut = c ^ 0xFFFFFFFFu;
    return YES;
}

/// 分块把源文件写进 zip 流，返回实际写入字节数。
static uint64_t wql_copy_to_file(const char *src, FILE *dst) {
    FILE *in = fopen(src, "rb");
    if (!in) return 0;
    uint8_t *buf = malloc(1u << 20);
    if (!buf) { fclose(in); return 0; }

    uint64_t total = 0;
    size_t n = 0;
    while ((n = fread(buf, 1, 1u << 20, in)) > 0) {
        if (fwrite(buf, 1, n, dst) != n) break;
        total += n;
    }
    free(buf);
    fclose(in);
    return total;
}

@implementation WQLZip

/// 打包全程流式：目录只记路径 + 体积，逐文件算 CRC、逐文件写盘，
/// 内存峰值固定 1MB 左右。旧版把每个文件都读成 NSData 存在数组里，
/// 相册/备忘录这类几千万字节的目录一打包就把进程顶到 jetsam 上限。
+ (BOOL)zipDirectory:(NSString *)dir
              toFile:(NSString *)zipPath
            maxBytes:(uint64_t)maxBytes
               error:(NSString **)error {
    NSFileManager *fm = [NSFileManager defaultManager];

    NSMutableArray<NSDictionary *> *entries = [NSMutableArray array];
    uint64_t total = 0;
    NSDirectoryEnumerator *e = [fm enumeratorAtPath:dir];
    for (NSString *rel in e) {
        NSString *full = [dir stringByAppendingPathComponent:rel];
        BOOL isDir = NO;
        if (![fm fileExistsAtPath:full isDirectory:&isDir] || isDir) continue;
        NSDictionary *attr = [fm attributesOfItemAtPath:full error:nil];
        uint64_t sz = [attr[NSFileSize] unsignedLongLongValue];
        total += sz;
        [entries addObject:@{ @"rel": rel, @"full": full, @"size": @(sz) }];
    }
    if (!entries.count) {
        if (error) *error = @"没有可打包的文件";
        return NO;
    }
    if (maxBytes > 0 && total > maxBytes) {
        if (error) *error = [NSString stringWithFormat:@"打包体积 %llu 超过上限 %llu",
                             (unsigned long long)total, (unsigned long long)maxBytes];
        return NO;
    }

    [fm removeItemAtPath:zipPath error:nil];
    FILE *out = fopen(zipPath.fileSystemRepresentation, "wb");
    if (!out) {
        if (error) *error = @"创建 zip 文件失败";
        return NO;
    }

    uint64_t offset = 0;
    NSMutableData *central = [NSMutableData data];
    BOOL failed = NO;

    for (NSDictionary *en in entries) {
        NSString *rel = en[@"rel"];
        NSString *full = en[@"full"];
        NSData *nameData = [rel dataUsingEncoding:NSUTF8StringEncoding];

        uint64_t size = 0;
        uint32_t crc = 0;
        if (!wql_crc_file(full.fileSystemRepresentation, &size, &crc)) {
            failed = YES;
            if (error) *error = [NSString stringWithFormat:@"读取失败 %@", rel];
            break;
        }

        NSMutableData *lh = [NSMutableData data];
        wql_put32(lh, 0x04034b50);          // local header signature
        wql_put16(lh, 20);                  // version needed
        wql_put16(lh, 0x0800);              // UTF-8 flag
        wql_put16(lh, 0);                   // store
        wql_put16(lh, 0);                   // mod time
        wql_put16(lh, 0);                   // mod date
        wql_put32(lh, crc);
        wql_put32(lh, (uint32_t)size);
        wql_put32(lh, (uint32_t)size);
        wql_put16(lh, (uint16_t)nameData.length);
        wql_put16(lh, 0);                   // extra len
        [lh appendData:nameData];

        if (fwrite(lh.bytes, 1, lh.length, out) != lh.length) {
            failed = YES;
            if (error) *error = @"写 zip 头失败";
            break;
        }
        uint64_t wrote = wql_copy_to_file(full.fileSystemRepresentation, out);
        if (wrote != size) {
            failed = YES;
            if (error) *error = [NSString stringWithFormat:@"写入不完整 %@", rel];
            break;
        }

        wql_put32(central, 0x02014b50);     // central header signature
        wql_put16(central, 20);             // version made by
        wql_put16(central, 20);             // version needed
        wql_put16(central, 0x0800);
        wql_put16(central, 0);
        wql_put16(central, 0);
        wql_put16(central, 0);
        wql_put32(central, crc);
        wql_put32(central, (uint32_t)size);
        wql_put32(central, (uint32_t)size);
        wql_put16(central, (uint16_t)nameData.length);
        wql_put16(central, 0);
        wql_put16(central, 0);
        wql_put16(central, 0);
        wql_put16(central, 0);
        wql_put32(central, 0);
        wql_put32(central, (uint32_t)offset);
        [central appendData:nameData];

        offset += lh.length + size;
    }

    if (!failed) {
        uint64_t centralOffset = offset;
        fwrite(central.bytes, 1, central.length, out);

        NSMutableData *eocd = [NSMutableData data];
        wql_put32(eocd, 0x06054b50);        // EOCD signature
        wql_put16(eocd, 0);
        wql_put16(eocd, 0);
        wql_put16(eocd, (uint16_t)entries.count);
        wql_put16(eocd, (uint16_t)entries.count);
        wql_put32(eocd, (uint32_t)central.length);
        wql_put32(eocd, (uint32_t)centralOffset);
        wql_put16(eocd, 0);                 // comment len
        fwrite(eocd.bytes, 1, eocd.length, out);
    }

    fclose(out);
    if (failed) {
        [fm removeItemAtPath:zipPath error:nil];
        return NO;
    }
    return YES;
}

@end