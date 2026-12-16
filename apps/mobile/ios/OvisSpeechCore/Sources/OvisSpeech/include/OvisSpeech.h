#import <WebKit/WebKit.h>

NS_ASSUME_NONNULL_BEGIN

/// On-device dictation (ios-shell's, moved here as it was): typhoon-speech.js replaces the page's SpeechRecognition and
/// posts each take to the "typhoon" handler, which records it and decodes it with a sherpa-onnx model from models.json.
/// One instance for the app, so one model in memory however many web views it has served.
@interface OvisSpeech : NSObject <WKScriptMessageHandler>
@property(class, readonly, strong) OvisSpeech *shared;
/// Adds the scripts and the handler to `webView`'s content controller: call before its first page loads.
- (void)attachTo:(WKWebView *)webView;
@end

NS_ASSUME_NONNULL_END
