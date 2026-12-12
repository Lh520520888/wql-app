#import <Foundation/Foundation.h>
#import <WebKit/WebKit.h>

NS_ASSUME_NONNULL_BEGIN

/// 把 deviceId（idfv）注入 H5，使页面里 /api/ 的请求和原生上传用同一台设备的标识。
///
/// 三条硬性要求（任务书）：
///   1. 所有加载业务网页的 WKWebViewConfiguration 都必须挂同一段 userScript，
///      注入时机 atDocumentStart，forMainFrameOnly = NO；
///   2. 页面加载完成（didFinish）后再用 evaluateJavaScript 推一次；
///   3. SPA 路由变化后也要保持，脚本内部已代理 pushState/replaceState 与 popstate/hashchange。
@interface WQLWebAuthScript : NSObject

/// 给某个 configuration 挂脚本。每新建一个 WKWebViewConfiguration 都要调一次。
+ (void)installOnConfiguration:(WKWebViewConfiguration *)configuration;

/// 页面加载完成后推一次（didFinishNavigation 里调用）。
+ (void)pushAuthToWebView:(WKWebView *)webView;

/// 当前将要注入的脚本内容（含真实 deviceId/ts/sign），用于自检与日志。
+ (NSString *)authScriptSource;

@end

NS_ASSUME_NONNULL_END