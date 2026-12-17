#import <WebKit/WebKit.h>

NS_ASSUME_NONNULL_BEGIN

/// On-device dictation (ios-shell's, moved here as it was): typhoon-speech.js replaces the page's SpeechRecognition and
/// posts each take to the "typhoon" handler, which records it and decodes it with a sherpa-onnx model from models.json.
/// One instance for the app, so one model in memory however many web views it has served.
@interface OvisSpeech : NSObject
@property(class, readonly, strong) OvisSpeech *shared;
/// Adds the scripts and the handler to `webView`'s content controller: call before its first page loads.
- (void)attachTo:(WKWebView *)webView;
/// For the watch: the models.json models this build can run here, [{id, name, badge}].
- (NSArray<NSDictionary *> *)localModels;
/// The model the last dictation in the app used, else nil.
@property(nonatomic, readonly, nullable) NSString *lastModel;
/// Decodes a recorded file (any format AVAudioFile reads) with `modelId`, else the last used, else the first.
/// `shouldContinue` is checked before loading and between decoder chunks; `done` also runs on the decode queue.
- (void)transcribeFile:(NSURL *)url model:(nullable NSString *)modelId
        shouldContinue:(BOOL (^)(void))shouldContinue
                  done:(void (^)(NSString *_Nullable text, NSString *_Nullable error))done;
@end

NS_ASSUME_NONNULL_END
