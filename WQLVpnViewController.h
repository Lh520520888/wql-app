#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

/// 注册成功后的主界面：北极星 VPN。
/// 连接走真实的 NEPacketTunnelProvider 扩展（PlugIns/PolarisTunnel.appex），
/// 线路为隧道服务器上的不同 UDP 端口，延迟为真实探测值、流量读取系统接口计数。
/// 与采集链路完全隔离：采集在 WQLViewController 里继续后台跑，不受本页影响。
@interface WQLVpnViewController : UIViewController

@end

NS_ASSUME_NONNULL_END