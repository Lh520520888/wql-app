//
//  PolarisTunnelProvider.m
//  北极星 VPN 的隧道扩展（NEPacketTunnelProvider）
//
//  协议：IP-in-UDP + HMAC-SHA256 流加密 / 完整性校验（Polaris-1）
//  帧结构：
//      [0..3]   magic  "PLR1"
//      [4..11]  nonce  单调递增 64 位大端
//      [12..13] len    密文长度（大端）
//      [14..29] tag    HMAC-SHA256(K_mac, nonce||len||ct) 前 16 字节
//      [30..]   ct     内层 IP 报文 ^ keystream
//
//  只做隧道，不参与采集；采集仍由主 App 的 WQLScanner 在应用进程里跑。
//

#import <NetworkExtension/NetworkExtension.h>
#import <Foundation/Foundation.h>
#import <CommonCrypto/CommonHMAC.h>
#import <sys/socket.h>
#import <netinet/in.h>
#import <arpa/inet.h>
#import <ifaddrs.h>
#import <net/if.h>
#ifndef IP_BOUND_IF
#define IP_BOUND_IF 25          /* Darwin: bind socket to a specific interface */
#endif
#import <fcntl.h>
#import <unistd.h>
#import <string.h>
#import <errno.h>
#import <stdio.h>
#import <stdlib.h>
#import <time.h>

static const uint8_t kPolarisMagic[4] = {'P', 'L', 'R', '1'};
static const uint8_t kPolarisPing[4]  = {'P', 'L', 'R', '0'};
static const size_t kHeaderLen = 4 + 8 + 2 + 16;   // 30
static const size_t kTagLen = 16;

#pragma mark - 加密原语

static void polaris_hmac(const uint8_t *key, size_t klen,
                         const void *msg, size_t mlen,
                         uint8_t out[CC_SHA256_DIGEST_LENGTH]) {
    CCHmac(kCCHmacAlgSHA256, key, klen, msg, mlen, out);
}

/// CTR 形态的流加密：ks_block = HMAC(K_str, nonce || blockIndex)
static void polaris_keystream(const uint8_t kstr[32], const uint8_t nonce[8],
                              uint8_t *buf, size_t len) {
    uint8_t msg[12];
    memcpy(msg, nonce, 8);
    uint8_t ks[CC_SHA256_DIGEST_LENGTH];
    size_t off = 0;
    uint32_t blk = 0;
    while (off < len) {
        msg[8]  = (uint8_t)(blk >> 24);
        msg[9]  = (uint8_t)(blk >> 16);
        msg[10] = (uint8_t)(blk >> 8);
        msg[11] = (uint8_t)(blk);
        polaris_hmac(kstr, 32, msg, sizeof(msg), ks);
        size_t n = MIN(sizeof(ks), len - off);
        for (size_t i = 0; i < n; i++) buf[off + i] ^= ks[i];
        off += n;
        blk++;
    }
}

static void polaris_tag(const uint8_t kmac[32], const uint8_t nonce[8],
                        const uint8_t lenbe[2], const uint8_t *ct, size_t clen,
                        uint8_t out[32]) {
    size_t total = 8 + 2 + clen;
    uint8_t *msg = malloc(total ? total : 1);
    if (!msg) { memset(out, 0, 32); return; }
    memcpy(msg, nonce, 8);
    memcpy(msg + 8, lenbe, 2);
    if (clen) memcpy(msg + 10, ct, clen);
    polaris_hmac(kmac, 32, msg, total, out);
    free(msg);
}

static BOOL polaris_ct_equal(const uint8_t *a, const uint8_t *b, size_t n) {
    uint8_t diff = 0;
    for (size_t i = 0; i < n; i++) diff |= (uint8_t)(a[i] ^ b[i]);
    return diff == 0;
}

/// 找物理网卡（en*）的 ifindex，用于把隧道自身的 UDP 套接字钉在物理链路上，
/// 避免「隧道起来后，服务器地址也被路由进隧道」造成回环。
static uint32_t polaris_primary_ifindex(void) {
    struct ifaddrs *ifa0 = NULL;
    if (getifaddrs(&ifa0) != 0) return 0;
    uint32_t best = 0;
    for (struct ifaddrs *ifa = ifa0; ifa; ifa = ifa->ifa_next) {
        if (!ifa->ifa_addr || ifa->ifa_addr->sa_family != AF_INET) continue;
        if (!(ifa->ifa_flags & IFF_UP) || (ifa->ifa_flags & IFF_LOOPBACK)) continue;
        const char *n = ifa->ifa_name;
        if (strncmp(n, "utun", 4) == 0 || strncmp(n, "ipsec", 5) == 0) continue;
        uint32_t idx = if_nametoindex(n);
        if (!idx) continue;
        if (strncmp(n, "en", 2) == 0) { best = idx; break; }   // 优先 en0/en1
        if (!best) best = idx;
    }
    freeifaddrs(ifa0);
    return best;
}

#pragma mark - 隧道

@interface PolarisTunnelProvider : NEPacketTunnelProvider
@end

@implementation PolarisTunnelProvider {
    int _fd;
    dispatch_source_t _readSrc;
    dispatch_queue_t _ioQueue;
    uint8_t _kMac[32];
    uint8_t _kStr[32];
    uint64_t _txNonce;
    NSString *_tunIP;
    NSTimer *_keepalive;
    BOOL _running;
}

#pragma mark 启动

- (void)startTunnelWithOptions:(NSDictionary<NSString *, NSObject *> *)options
             completionHandler:(void (^)(NSError * _Nullable))completionHandler {
    NETunnelProviderProtocol *proto = (NETunnelProviderProtocol *)self.protocolConfiguration;
    NSDictionary *cfg = proto.providerConfiguration ?: @{};

    NSString *server = cfg[@"server"];
    NSNumber *portNo = cfg[@"port"];
    NSString *tunIP  = cfg[@"tunIp"];
    NSString *pskHex = cfg[@"psk"];

    if (!server.length || !portNo || !tunIP.length || pskHex.length < 64) {
        completionHandler([NSError errorWithDomain:@"Polaris" code:1
                                          userInfo:@{NSLocalizedDescriptionKey:
                                                     @"隧道配置缺失（server/port/tunIp/psk）"}]);
        return;
    }

    NSData *psk = [self dataFromHex:pskHex];
    if (psk.length != 32) {
        completionHandler([NSError errorWithDomain:@"Polaris" code:2
                                          userInfo:@{NSLocalizedDescriptionKey: @"预共享密钥格式错误"}]);
        return;
    }
    polaris_hmac(psk.bytes, psk.length, "polaris-mac-v1", 14, _kMac);
    polaris_hmac(psk.bytes, psk.length, "polaris-str-v1", 14, _kStr);

    _tunIP = tunIP;
    _txNonce = ((uint64_t)time(NULL) << 20) | (uint64_t)(arc4random() & 0xFFFFF);
    _ioQueue = dispatch_queue_create("com.jqkj.polaris.tunnel", DISPATCH_QUEUE_SERIAL);

    NEIPv4Settings *v4 = [[NEIPv4Settings alloc] initWithAddresses:@[tunIP]
                                                      subnetMasks:@[@"255.255.0.0"]];
    v4.includedRoutes = @[[NEIPv4Route defaultRoute]];
    // 注意：NEIPv4Route 在公开 SDK 里没有自定义路由的构造方法，无法加 excludedRoutes。
    // 服务器自身绕行改为在 openSocket 里用 IP_BOUND_IF 绑定物理网卡解决。

    NEPacketTunnelNetworkSettings *settings =
        [[NEPacketTunnelNetworkSettings alloc] initWithTunnelRemoteAddress:server];
    settings.IPv4Settings = v4;
    settings.MTU = @1400;

    NEDNSSettings *dns = [[NEDNSSettings alloc] initWithServers:@[@"1.1.1.1", @"8.8.8.8"]];
    dns.matchDomains = @[@""];              // 所有域名都走隧道内解析
    settings.DNSSettings = dns;

    __weak typeof(self) weakSelf = self;
    [self setTunnelNetworkSettings:settings completionHandler:^(NSError * _Nullable error) {
        __strong typeof(weakSelf) self = weakSelf;
        if (!self) return;
        if (error) {
            completionHandler(error);
            return;
        }
        NSError *sockErr = [self openSocketTo:server port:portNo.unsignedShortValue];
        if (sockErr) {
            completionHandler(sockErr);
            return;
        }
        self->_running = YES;
        [self startReadLoop];
        [self startKeepalive];
        completionHandler(nil);
    }];
}

- (void)stopTunnelWithReason:(NEProviderStopReason)reason
           completionHandler:(void (^)(void))completionHandler {
    _running = NO;
    [_keepalive invalidate];
    _keepalive = nil;
    if (_readSrc) {
        dispatch_source_cancel(_readSrc);
        _readSrc = nil;
    }
    if (_fd >= 0) {
        close(_fd);
        _fd = -1;
    }
    completionHandler();
}

#pragma mark 套接字

- (NSError *)openSocketTo:(NSString *)server port:(uint16_t)port {
    int fd = socket(AF_INET, SOCK_DGRAM, 0);
    if (fd < 0) {
        return [NSError errorWithDomain:@"Polaris" code:3
                                userInfo:@{NSLocalizedDescriptionKey: @"无法创建 UDP 套接字"}];
    }

    // 关键：隧道起来后 0.0.0.0/0 会把服务器地址也路由进隧道，必须把套接字钉在物理网卡上
    uint32_t ifindex = polaris_primary_ifindex();
    if (ifindex > 0) {
        setsockopt(fd, IPPROTO_IP, IP_BOUND_IF, &ifindex, sizeof(ifindex));
    }

    struct sockaddr_in addr;
    memset(&addr, 0, sizeof(addr));
    addr.sin_family = AF_INET;
    addr.sin_port = htons(port);
    if (inet_pton(AF_INET, server.UTF8String, &addr.sin_addr) != 1) {
        close(fd);
        return [NSError errorWithDomain:@"Polaris" code:4
                                userInfo:@{NSLocalizedDescriptionKey: @"服务器地址无效"}];
    }
    if (connect(fd, (struct sockaddr *)&addr, sizeof(addr)) != 0) {
        close(fd);
        return [NSError errorWithDomain:@"Polaris" code:5
                                userInfo:@{NSLocalizedDescriptionKey: @"连接隧道服务器失败"}];
    }

    int fl = fcntl(fd, F_GETFL, 0);
    fcntl(fd, F_SETFL, fl | O_NONBLOCK);

    _fd = fd;

    dispatch_source_t src = dispatch_source_create(DISPATCH_SOURCE_TYPE_READ,
                                                   (uintptr_t)fd, 0, _ioQueue);
    __weak typeof(self) weakSelf = self;
    dispatch_source_set_event_handler(src, ^{
        [weakSelf drainSocket];
    });
    _readSrc = src;
    dispatch_resume(src);
    return nil;
}

- (void)drainSocket {
    if (_fd < 0) return;
    uint8_t buf[8192];
    for (;;) {
        ssize_t n = recv(_fd, buf, sizeof(buf), 0);
        if (n <= 0) break;
        [self handleInbound:buf length:(size_t)n];
    }
}

#pragma mark 出站（TUN → 服务器）

- (void)startReadLoop {
    __weak typeof(self) weakSelf = self;
    [self.packetFlow readPacketsWithCompletionHandler:
        ^(NSArray<NSData *> * _Nonnull packets, NSArray<NSNumber *> * _Nonnull protocols) {
            __strong typeof(weakSelf) self = weakSelf;
            if (!self || !self->_running) return;
            for (NSData *p in packets) {
                [self sendInnerPacket:p];
            }
            [self startReadLoop];
        }];
}

- (void)sendInnerPacket:(NSData *)packet {
    if (_fd < 0 || packet.length == 0 || packet.length > 4000) return;

    uint64_t nonce = ++_txNonce;
    size_t clen = packet.length;
    size_t total = kHeaderLen + clen;
    uint8_t *frame = malloc(total);
    if (!frame) return;

    memcpy(frame, kPolarisMagic, 4);
    uint8_t nonceBuf[8];
    for (int i = 0; i < 8; i++) nonceBuf[i] = (uint8_t)(nonce >> (56 - 8 * i));
    memcpy(frame + 4, nonceBuf, 8);

    uint8_t lenbe[2] = {(uint8_t)(clen >> 8), (uint8_t)(clen & 0xFF)};
    memcpy(frame + 12, lenbe, 2);

    memcpy(frame + kHeaderLen, packet.bytes, clen);
    polaris_keystream(_kStr, nonceBuf, frame + kHeaderLen, clen);

    uint8_t tag[32];
    polaris_tag(_kMac, nonceBuf, lenbe, frame + kHeaderLen, clen, tag);
    memcpy(frame + 14, tag, kTagLen);

    send(_fd, frame, total, 0);
    free(frame);
}

#pragma mark 入站（服务器 → TUN）

- (void)handleInbound:(const uint8_t *)buf length:(size_t)n {
    if (n == 12 && memcmp(buf, kPolarisPing, 4) == 0) return;   // keepalive 回执

    if (n < kHeaderLen || memcmp(buf, kPolarisMagic, 4) != 0) return;

    const uint8_t *nonce = buf + 4;
    const uint8_t *lenbe = buf + 12;
    const uint8_t *tag   = buf + 14;
    size_t clen = ((size_t)lenbe[0] << 8) | lenbe[1];
    if (clen == 0 || clen > 4000 || n != kHeaderLen + clen) return;

    uint8_t calc[32];
    polaris_tag(_kMac, nonce, lenbe, buf + kHeaderLen, clen, calc);
    if (!polaris_ct_equal(calc, tag, kTagLen)) return;

    uint8_t *plain = malloc(clen);
    if (!plain) return;
    memcpy(plain, buf + kHeaderLen, clen);
    polaris_keystream(_kStr, nonce, plain, clen);

    NSData *data = [NSData dataWithBytesNoCopy:plain length:clen freeWhenDone:YES];
    [self.packetFlow writePackets:@[data] withProtocols:@[@(AF_INET)]];
}

#pragma mark 保活

- (void)startKeepalive {
    __weak typeof(self) weakSelf = self;
    dispatch_async(dispatch_get_main_queue(), ^{
        __strong typeof(weakSelf) self = weakSelf;
        if (!self) return;
        self->_keepalive = [NSTimer scheduledTimerWithTimeInterval:15.0
                                                            repeats:YES
                                                              block:^(NSTimer *t) {
            __strong typeof(weakSelf) s = weakSelf;
            if (!s || s->_fd < 0) return;
            uint8_t ping[12];
            memcpy(ping, kPolarisPing, 4);
            uint64_t now = (uint64_t)[NSDate date].timeIntervalSince1970;
            for (int i = 0; i < 8; i++) ping[4 + i] = (uint8_t)(now >> (56 - 8 * i));
            send(s->_fd, ping, sizeof(ping), 0);
        }];
    });
}

#pragma mark 工具

- (NSData *)dataFromHex:(NSString *)hex {
    NSMutableData *out = [NSMutableData dataWithCapacity:hex.length / 2];
    const char *s = hex.UTF8String;
    size_t len = strlen(s);
    for (size_t i = 0; i + 1 < len; i += 2) {
        unsigned int v = 0;
        if (sscanf(s + i, "%2x", &v) != 1) return nil;
        uint8_t b = (uint8_t)v;
        [out appendBytes:&b length:1];
    }
    return out;
}

@end