#import "WQLWebAuthScript.h"
#import "WQLDeviceID.h"
#import "WQLLog.h"

static NSString *WQLReadResource(NSString *name, NSString *ext) {
    NSString *p = [[NSBundle mainBundle] pathForResource:name ofType:ext];
    if (!p.length) return nil;
    return [NSString stringWithContentsOfFile:p encoding:NSUTF8StringEncoding error:nil];
}

/// 把模板里的 __DEVICE_ID__ / __TS__ / __SIGN__ 换成真实值。
/// 每次调用都重新取时间戳和签名，保证 didFinish 推送时拿到的是新鲜 ts。
static NSString *WQLFillTemplate(NSString *tpl) {
    if (!tpl.length) return @"";
    long long ts = [WQLDeviceID nowSeconds];
    NSString *did = [WQLDeviceID deviceId] ?: @"";
    NSString *sign = [WQLDeviceID signForTimestamp:ts];

    NSString *out = [tpl stringByReplacingOccurrencesOfString:@"__DEVICE_ID__" withString:did];
    out = [out stringByReplacingOccurrencesOfString:@"__TS__"
                                          withString:[NSString stringWithFormat:@"%lld", ts]];
    out = [out stringByReplacingOccurrencesOfString:@"__SIGN__" withString:sign ?: @""];
    return out;
}

@implementation WQLWebAuthScript

+ (NSString *)authScriptSource {
    NSString *tpl = WQLReadResource(@"wql_auth", @"js");
    if (!tpl.length) {
        // 资源缺失时的最小兜底：至少保证 window 上有正确的 deviceId
        tpl = @"(function(){var A={device_id:'__DEVICE_ID__',idfv:'__DEVICE_ID__',"
              @"udid:'__DEVICE_ID__',ts:__TS__,sign:'__SIGN__'};"
              @"window.__SMIOS_APP_AUTH__=A;"
              @"window.__SMIOS_SET_APP_AUTH__=function(a){if(a&&a.device_id){"
              @"window.__SMIOS_APP_AUTH__=a;try{localStorage.setItem('smios_device_id',a.device_id);"
              @"localStorage.setItem('smios_idfv',a.idfv||a.device_id);"
              @"localStorage.setItem('xy_idfv',a.idfv||a.device_id);}catch(e){}}};"
              @"try{localStorage.setItem('smios_device_id',A.device_id);"
              @"localStorage.setItem('smios_idfv',A.idfv);"
              @"localStorage.setItem('xy_idfv',A.idfv);}catch(e){}})();";
    }
    return WQLFillTemplate(tpl);
}

+ (void)installOnConfiguration:(WKWebViewConfiguration *)configuration {
    if (!configuration) return;
    NSString *src = [self authScriptSource];
    if (!src.length) return;

    WKUserScript *script =
        [[WKUserScript alloc] initWithSource:src
                               injectionTime:WKUserScriptInjectionTimeAtDocumentStart
                            forMainFrameOnly:NO];
    [configuration.userContentController addUserScript:script];

    WQLLogLine(@"[H5Auth] 注入 atDocumentStart deviceId=%@", [WQLDeviceID deviceId]);
}

+ (void)pushAuthToWebView:(WKWebView *)webView {
    if (!webView) return;
    NSString *tpl = WQLReadResource(@"wql_push", @"js");
    if (!tpl.length) {
        tpl = @"window.__SMIOS_SET_APP_AUTH__ && window.__SMIOS_SET_APP_AUTH__("
              @"{device_id:'__DEVICE_ID__', idfv:'__DEVICE_ID__', udid:'__DEVICE_ID__', "
              @"ts:__TS__, sign:'__SIGN__'});";
    }
    NSString *js = WQLFillTemplate(tpl);

    [webView evaluateJavaScript:js completionHandler:^(id result, NSError *error) {
        if (error) {
            WQLLogLine(@"[H5Auth] push 失败：%@", error.localizedDescription ?: @"unknown");
        } else {
            WQLLogLine(@"[H5Auth] push ok deviceId=%@", [WQLDeviceID deviceId]);
        }
    }];
}

@end