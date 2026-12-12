// Ovis for iPhone, the light way: Ovis's own web UI, reached through an SSH tunnel to the PC (tunnel.c), in a WKWebView,
// with dictation routed by language (models.json): sherpa-onnx models such as Typhoon (Thai) run on the phone, the rest
// stay with the page's recognizer (Apple's).
#import <AVFoundation/AVFoundation.h>
#import <UIKit/UIKit.h>
#import <WebKit/WebKit.h>
#include "sherpa-onnx/c-api/c-api.h"
#include "tunnel.h"

// compiler-rt's helper behind @available, which the static onnxruntime uses; Nix's clang ships no Darwin builtins.
int32_t __isPlatformVersionAtLeast(uint32_t platform, uint32_t major, uint32_t minor, uint32_t subminor) {
  NSOperatingSystemVersion v = {(NSInteger)major, (NSInteger)minor, (NSInteger)subminor};
  return [[NSProcessInfo processInfo] isOperatingSystemAtLeastVersion:v];
}

static const double kRate = 16000;
// Long takes decode in pieces of a model's "chunkSeconds", default 30, which bounds the encoder's memory. Whisper
// needs less: sherpa cuts its input at 29.5 s and fits up to 10 s of tail padding inside 30 s to find the end.
static const int32_t kChunkSeconds = 30;
static const int64_t kIdleFreeSeconds = 120;  // the model holds ~0.3-0.9 GB: drop it when dictation pauses

// One models.json entry (engine "sherpa") as a recognizer; its files sit in the bundle's model/<id>/.
static const SherpaOnnxOfflineRecognizer *makeRecognizer(NSDictionary *model) {
  NSString *dir = [[NSBundle.mainBundle.bundlePath stringByAppendingPathComponent:@"model"] stringByAppendingPathComponent:model[@"id"]];
  NSDictionary *files = model[@"files"];
  NSMutableArray *keep = [NSMutableArray array];  // each C path lives only as long as its NSString
  const char * (^file)(NSString *) = ^(NSString *key) {
    NSString *path = [dir stringByAppendingPathComponent:files[key]];
    [keep addObject:path];
    return path.UTF8String;
  };
  NSString *family = model[@"family"];
  SherpaOnnxOfflineRecognizerConfig config;
  memset(&config, 0, sizeof(config));
  config.feat_config.sample_rate = 16000;
  config.feat_config.feature_dim = 80;
  config.model_config.tokens = file(@"tokens");
  config.model_config.num_threads = [model[@"threads"] intValue] ?: 2;  // benchmark: 2 fastest on iPhone, 4 no better
  config.model_config.provider = "cpu";
  config.decoding_method = "greedy_search";
  // a new family is one case here: its fields are the SherpaOnnxOffline*ModelConfig structs in c-api.h
  if ([family isEqual:@"transducer"] || [family isEqual:@"nemo_transducer"]) {
    config.model_config.transducer.encoder = file(@"encoder");
    config.model_config.transducer.decoder = file(@"decoder");
    config.model_config.transducer.joiner = file(@"joiner");
    if ([family isEqual:@"nemo_transducer"]) config.model_config.model_type = "nemo_transducer";
  } else if ([family isEqual:@"whisper"]) {
    NSString *language = model[@"language"] ?: @"";  // set it: detection costs time and guesses wrong on short takes
    [keep addObject:language];
    config.model_config.whisper.encoder = file(@"encoder");
    config.model_config.whisper.decoder = file(@"decoder");
    config.model_config.whisper.language = language.UTF8String;
    config.model_config.whisper.task = "transcribe";
    config.model_config.whisper.tail_paddings = -1;
  } else {
    return NULL;
  }
  return SherpaOnnxCreateOfflineRecognizer(&config);
}

static NSString *decode(const SherpaOnnxOfflineRecognizer *recognizer, const float *samples, int32_t n) {
  const SherpaOnnxOfflineStream *stream = SherpaOnnxCreateOfflineStream(recognizer);
  SherpaOnnxAcceptWaveformOffline(stream, 16000, samples, n);
  SherpaOnnxDecodeOfflineStream(recognizer, stream);
  const SherpaOnnxOfflineRecognizerResult *result = SherpaOnnxGetOfflineStreamResult(stream);
  NSString *text = (result && result->text) ? [NSString stringWithUTF8String:result->text] : nil;
  SherpaOnnxDestroyOfflineRecognizerResult(result);
  SherpaOnnxDestroyOfflineStream(stream);
  return text ?: @"";
}

static NSString *jsonText(id value) {
  NSData *data = [NSJSONSerialization dataWithJSONObject:value options:NSJSONWritingFragmentsAllowed error:nil];
  return data ? [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] : @"null";
}

@interface Shell : UIViewController <WKNavigationDelegate, WKUIDelegate, WKScriptMessageHandler>
- (void)tunnel:(NSString *)kind detail:(NSString *)detail;
@end

static const int kOvisPort = 7317;
static NSString *const kSeedService = @"ovis-th.ssh";  // the app's first name: renaming it would orphan installed keys

// The 32-byte ed25519 seed, made on first use and kept on this device only (never synced, never in a backup).
static NSData *phoneSeed(void) {
  NSDictionary *query = @{(id)kSecClass: (id)kSecClassGenericPassword, (id)kSecAttrService: kSeedService,
                          (id)kSecAttrAccount: @"ed25519", (id)kSecReturnData: @YES};
  CFTypeRef found = NULL;
  OSStatus status = SecItemCopyMatching((__bridge CFDictionaryRef)query, &found);
  if (status == errSecSuccess) return CFBridgingRelease(found);
  NSURL *file = [[NSFileManager.defaultManager URLsForDirectory:NSApplicationSupportDirectory inDomains:NSUserDomainMask].firstObject
                 URLByAppendingPathComponent:@"ssh-seed"];
  if (status == errSecMissingEntitlement) {  // shortcut: a host that gives the app no Keychain gets a sandbox file instead
    NSData *saved = [NSData dataWithContentsOfURL:file];
    if (saved.length == 32) return saved;
  } else if (status != errSecItemNotFound) {
    return nil;  // locked or failing: a new key here would lock this iPhone out of the PC for good
  }
  NSMutableData *seed = [NSMutableData dataWithLength:32];
  if (SecRandomCopyBytes(kSecRandomDefault, 32, seed.mutableBytes) != errSecSuccess) return nil;
  if (status == errSecMissingEntitlement) {
    [NSFileManager.defaultManager createDirectoryAtURL:file.URLByDeletingLastPathComponent withIntermediateDirectories:YES attributes:nil error:nil];
    if (![seed writeToURL:file options:NSDataWritingAtomic | NSDataWritingFileProtectionCompleteUntilFirstUserAuthentication error:nil]) return nil;
    [file setResourceValue:@YES forKey:NSURLIsExcludedFromBackupKey error:nil];
    return seed;
  }
  NSMutableDictionary *add = [query mutableCopy];
  [add removeObjectForKey:(id)kSecReturnData];
  add[(id)kSecValueData] = seed;
  add[(id)kSecAttrAccessible] = (id)kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly;
  return SecItemAdd((__bridge CFDictionaryRef)add, NULL) == errSecSuccess ? seed : nil;
}

static void tunnelEvent(void *ctx, const char *kind, const char *detail) {
  Shell *shell = (__bridge Shell *)ctx;
  NSString *k = @(kind), *d = detail ? @(detail) : nil;
  dispatch_async(dispatch_get_main_queue(), ^{ [shell tunnel:k detail:d]; });
}

@implementation Shell {
  WKWebView *_web;
  AVAudioEngine *_engine;
  NSMutableData *_samples;  // the take's 16 kHz mono float32, appended on the audio thread
  int _take;                // the page's id of the take now recording, 0 when none (main thread only)
  NSDictionary *_takeModel;  // the models.json entry that take decodes with (main thread only)
  dispatch_queue_t _asr;    // serial: every use of _recognizer, _loaded and _idleToken
  const SherpaOnnxOfflineRecognizer *_recognizer;
  NSDictionary *_loaded;    // the models.json entry _recognizer was made from: one model in memory at a time
  NSUInteger _idleToken;
  NSArray<NSDictionary *> *_models;
  tun *_tun;                // lives as long as the app
  BOOL _opened;             // the page was loaded once: later drops are the tunnel's to mend, and the page's
  UIAlertController *_status;
  NSDate *_backgroundAt;
}

- (UIStatusBarStyle)preferredStatusBarStyle { return UIStatusBarStyleLightContent; }

- (void)viewDidLoad {
  [super viewDidLoad];
  UIColor *background = [UIColor colorWithRed:0x12 / 255.0 green:0x10 / 255.0 blue:0x0e / 255.0 alpha:1];
  self.view.backgroundColor = background;
  _asr = dispatch_queue_create("typhoon", DISPATCH_QUEUE_SERIAL);

  WKWebViewConfiguration *config = [WKWebViewConfiguration new];
  NSData *registry = [NSData dataWithContentsOfFile:[NSBundle.mainBundle pathForResource:@"models" ofType:@"json"]];
  _models = (registry ? [NSJSONSerialization JSONObjectWithData:registry options:0 error:nil] : nil) ?: @[];
  NSString *setup = [NSString stringWithFormat:@"window.__stt = { models: %@ };", jsonText(_models)];
  NSString *js = [NSString stringWithContentsOfFile:[NSBundle.mainBundle pathForResource:@"typhoon-speech" ofType:@"js"]
                                           encoding:NSUTF8StringEncoding error:nil];
  for (NSString *source in @[ setup, js ]) {
    [config.userContentController addUserScript:[[WKUserScript alloc] initWithSource:source
                                                                       injectionTime:WKUserScriptInjectionTimeAtDocumentStart
                                                                    forMainFrameOnly:YES]];
  }
  [config.userContentController addScriptMessageHandler:self name:@"typhoon"];
  config.allowsInlineMediaPlayback = YES;

  _web = [[WKWebView alloc] initWithFrame:self.view.bounds configuration:config];
  _web.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
  _web.navigationDelegate = self;
  _web.UIDelegate = self;
  _web.opaque = NO;
  _web.backgroundColor = background;
  _web.scrollView.contentInsetAdjustmentBehavior = UIScrollViewContentInsetAdjustmentNever;
  [self.view addSubview:_web];

  UILongPressGestureRecognizer *press = [[UILongPressGestureRecognizer alloc] initWithTarget:self action:@selector(pressed:)];
  press.numberOfTouchesRequired = 3;
  [_web addGestureRecognizer:press];

  [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(enteredBackground) name:UIApplicationDidEnterBackgroundNotification object:nil];
  [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(foreground) name:UIApplicationWillEnterForegroundNotification object:nil];
  _tun = tun_open(kOvisPort, kOvisPort, tunnelEvent, (__bridge void *)self);
  NSString *taken = [NSString stringWithFormat:@"Another app holds port %d on this iPhone (%s). Close it and reopen this one.", kOvisPort, strerror(errno)];
  // after the window is up: an alert from viewDidLoad would have nothing to show on
  dispatch_async(dispatch_get_main_queue(), ^{ if (self->_tun) [self connect]; else [self showStatus:taken]; });
}

// MARK: the SSH tunnel to the PC (tunnel.c): this iPhone's 127.0.0.1:7317 is the PC's, where Ovis serves its own
// machine without pairing, so the page loads http://127.0.0.1:7317/ as a browser on the PC would.


- (NSString *)target { return [NSUserDefaults.standardUserDefaults stringForKey:@"ssh"]; }

- (NSString *)publicLine {
  NSData *seed = phoneSeed();
  char line[200];
  if (!seed || tun_public_line(seed.bytes, "ovis-iphone", line, sizeof line)) return nil;
  return @(line);
}

- (void)connect {
  // user@host or user@host:port; shortcut: no [IPv6]:port form, add it if a PC is ever reached by a v6 literal
  NSString *target = [self target];
  NSRange at = [target rangeOfString:@"@"];
  if (!target || at.location == NSNotFound) { [self askTarget:@"Your PC's SSH login, like you@192.168.1.20"]; return; }
  NSString *user = [target substringToIndex:at.location], *host = [target substringFromIndex:at.location + 1];
  int port = 22;
  NSRange colon = [host rangeOfString:@":" options:NSBackwardsSearch];
  if (colon.location != NSNotFound) { port = [host substringFromIndex:colon.location + 1].intValue ?: 22; host = [host substringToIndex:colon.location]; }
  NSData *seed = phoneSeed();
  if (!seed) { [self showStatus:@"The iPhone's Keychain did not give this app its SSH key. Unlock the iPhone and retry."]; return; }
  NSString *hostKey = [NSUserDefaults.standardUserDefaults stringForKey:@"hostkey"];
  tun_set(_tun, host.UTF8String, port, user.UTF8String, seed.bytes, hostKey.UTF8String);
  tun_reconnect(_tun);
}

- (void)tunnel:(NSString *)kind detail:(NSString *)detail {
  if ([kind isEqual:@"up"]) {
    if (_status) { [_status dismissViewControllerAnimated:YES completion:nil]; _status = nil; }
    if (!_opened) {
      _opened = YES;
      [_web loadRequest:[NSURLRequest requestWithURL:[NSURL URLWithString:[NSString stringWithFormat:@"http://127.0.0.1:%d/", kOvisPort]]]];
    }
  } else if ([kind isEqual:@"down"]) {
    if (!_opened) [self showStatus:[NSString stringWithFormat:@"Can't reach the PC yet (%@). Trying again…", detail]];
  } else if ([kind hasPrefix:@"hostkey"]) {
    [self askHostKey:detail changed:[kind isEqual:@"hostkey-changed"]];
  } else if ([kind isEqual:@"auth"]) {
    [self showKey:@"The PC does not accept this iPhone's key yet. Add this line to its authorized keys, then tap Retry."];
  }
}

- (void)foreground {
  if (!_tun) return;
  tun_relisten(_tun);
  // iOS froze the connection while the app was away: a new one now beats waiting for the old to time out
  if (_backgroundAt && -_backgroundAt.timeIntervalSinceNow > 5 && [self target]) tun_reconnect(_tun);
  _backgroundAt = nil;
}

- (void)present:(UIAlertController *)alert {
  if (!self.presentedViewController) [self presentViewController:alert animated:YES completion:nil];
}

// A question the tunnel waits on (host key, key setup) must not be lost behind the status alert it replaces.
- (void)presentReplacingStatus:(UIAlertController *)alert {
  UIAlertController *status = _status;
  _status = nil;
  if (status.presentingViewController) [status dismissViewControllerAnimated:NO completion:^{ [self present:alert]; }];
  else [self present:alert];
}

// One status alert at a time, replaced as the tunnel reports; "up" takes it away.
- (void)showStatus:(NSString *)message {
  if (_status && _status.presentingViewController) { _status.message = message; return; }
  UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"Ovis" message:message preferredStyle:UIAlertControllerStyleAlert];
  [alert addAction:[UIAlertAction actionWithTitle:@"SSH target…" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
    self->_status = nil;
    dispatch_async(dispatch_get_main_queue(), ^{ [self askTarget:nil]; });
  }]];
  [alert addAction:[UIAlertAction actionWithTitle:@"Retry now" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
    self->_status = nil;
    [self connect];
    if (self->_opened) [self->_web reload];
  }]];
  if (!self.presentedViewController) { _status = alert; [self presentViewController:alert animated:YES completion:nil]; }
}

- (void)pressed:(UILongPressGestureRecognizer *)press {
  if (press.state != UIGestureRecognizerStateBegan) return;
  UIAlertController *sheet = [UIAlertController alertControllerWithTitle:nil message:nil preferredStyle:UIAlertControllerStyleActionSheet];
  [sheet addAction:[UIAlertAction actionWithTitle:@"Speech model…" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
    dispatch_async(dispatch_get_main_queue(), ^{ [self askModel]; });
  }]];
  [sheet addAction:[UIAlertAction actionWithTitle:@"SSH target…" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
    dispatch_async(dispatch_get_main_queue(), ^{ [self askTarget:nil]; });
  }]];
  [sheet addAction:[UIAlertAction actionWithTitle:@"This iPhone's SSH key…" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
    dispatch_async(dispatch_get_main_queue(), ^{ [self showKey:@"The PC lets this iPhone in with this line in its authorized keys."]; });
  }]];
  [sheet addAction:[UIAlertAction actionWithTitle:@"Cancel" style:UIAlertActionStyleCancel handler:nil]];
  [self presentSheet:sheet];
}

- (void)presentSheet:(UIAlertController *)sheet {
  sheet.popoverPresentationController.sourceView = self.view;  // iPad shows an action sheet as a popover
  sheet.popoverPresentationController.sourceRect = CGRectMake(CGRectGetMidX(self.view.bounds), CGRectGetMaxY(self.view.bounds) - 80, 1, 1);
  [self present:sheet];
}

// MARK: speech model menu (typhoon-speech.js builds the rows and keeps the choice)

- (void)askModel {
  [_web evaluateJavaScript:@"window.__sttMenu && window.__sttMenu()" completionHandler:nil];
}

- (void)showModelMenu:(NSArray *)items {
  [[[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleMedium] impactOccurred];
  UIAlertController *sheet = [UIAlertController alertControllerWithTitle:@"Speech model"
                                                                 message:@"Hold the mic to open this. Auto follows Ovis's Dictation language and uses the model you last picked for it."
                                                          preferredStyle:UIAlertControllerStyleActionSheet];
  for (NSDictionary *item in items) {
    if (![item isKindOfClass:NSDictionary.class] || ![item[@"id"] isKindOfClass:NSString.class] || ![item[@"title"] isKindOfClass:NSString.class]) continue;
    NSString *js = [NSString stringWithFormat:@"window.__sttChoose && window.__sttChoose(%@)", jsonText(item[@"id"])];
    [sheet addAction:[UIAlertAction actionWithTitle:item[@"title"] style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
      [self->_web evaluateJavaScript:js completionHandler:nil];
    }]];
  }
  [sheet addAction:[UIAlertAction actionWithTitle:@"Cancel" style:UIAlertActionStyleCancel handler:nil]];
  [self presentSheet:sheet];
}

- (void)askTarget:(NSString *)message {
  UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"SSH target"
                                                                 message:message ?: @"user@host, or user@host:port"
                                                          preferredStyle:UIAlertControllerStyleAlert];
  [alert addTextFieldWithConfigurationHandler:^(UITextField *field) {
    field.text = [self target];
    field.placeholder = @"you@192.168.1.20";
    field.keyboardType = UIKeyboardTypeURL;
    field.autocorrectionType = UITextAutocorrectionTypeNo;
    field.autocapitalizationType = UITextAutocapitalizationTypeNone;
  }];
  [alert addAction:[UIAlertAction actionWithTitle:@"Cancel" style:UIAlertActionStyleCancel handler:nil]];
  [alert addAction:[UIAlertAction actionWithTitle:@"Connect" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
    NSString *text = [alert.textFields.firstObject.text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
    if ([text rangeOfString:@"@"].location == NSNotFound) { dispatch_async(dispatch_get_main_queue(), ^{ [self askTarget:@"It needs a user: user@host"]; }); return; }
    if (![text isEqualToString:[self target]]) [NSUserDefaults.standardUserDefaults removeObjectForKey:@"hostkey"];  // another PC, another key
    [NSUserDefaults.standardUserDefaults setObject:text forKey:@"ssh"];
    [self connect];
  }]];
  [self present:alert];
}

- (void)askHostKey:(NSString *)fingerprint changed:(BOOL)changed {
  NSString *message = changed
      ? [NSString stringWithFormat:@"The PC's SSH host key is NOT the one this app trusted before:\n\n%@\n\nThat happens after reinstalling the PC, "
                                   @"or when someone else answers in its place. Trust it only if it matches on the PC:\n"
                                   @"ssh-keygen -lf /etc/ssh/ssh_host_ed25519_key.pub", fingerprint]
      : [NSString stringWithFormat:@"First connection to %@. Its SSH host key:\n\n%@\n\nTrust it only if it matches on the PC:\n"
                                   @"ssh-keygen -lf /etc/ssh/ssh_host_ed25519_key.pub", [self target], fingerprint];
  UIAlertController *alert = [UIAlertController alertControllerWithTitle:changed ? @"Host key changed" : @"Check the host key"
                                                                 message:message preferredStyle:UIAlertControllerStyleAlert];
  [alert addAction:[UIAlertAction actionWithTitle:@"Cancel" style:UIAlertActionStyleCancel handler:nil]];
  [alert addAction:[UIAlertAction actionWithTitle:@"It matches, trust it" style:UIAlertActionStyleDestructive handler:^(UIAlertAction *a) {
    [NSUserDefaults.standardUserDefaults setObject:fingerprint forKey:@"hostkey"];
    [self connect];
  }]];
  [self presentReplacingStatus:alert];
}

- (void)showKey:(NSString *)message {
  NSString *line = [self publicLine];
  if (!line) { [self showStatus:@"The iPhone's Keychain did not give this app its SSH key. Unlock the iPhone and retry."]; return; }
  UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"This iPhone's SSH key"
                                                                 message:[NSString stringWithFormat:@"%@\n\n%@", message, line]
                                                          preferredStyle:UIAlertControllerStyleAlert];
  [alert addAction:[UIAlertAction actionWithTitle:@"Copy" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
    UIPasteboard.generalPasteboard.string = line;
  }]];
  [alert addAction:[UIAlertAction actionWithTitle:@"Share…" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
    UIActivityViewController *share = [[UIActivityViewController alloc] initWithActivityItems:@[ line ] applicationActivities:nil];
    share.popoverPresentationController.sourceView = self.view;
    share.popoverPresentationController.sourceRect = CGRectMake(CGRectGetMidX(self.view.bounds), CGRectGetMidY(self.view.bounds), 1, 1);
    dispatch_async(dispatch_get_main_queue(), ^{ [self presentViewController:share animated:YES completion:nil]; });
  }]];
  [alert addAction:[UIAlertAction actionWithTitle:@"Retry" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) { [self connect]; }]];
  [alert addAction:[UIAlertAction actionWithTitle:@"Close" style:UIAlertActionStyleCancel handler:nil]];
  [self presentReplacingStatus:alert];
}

- (void)webView:(WKWebView *)webView didFailProvisionalNavigation:(WKNavigation *)navigation withError:(NSError *)error {
  if ([error.domain isEqualToString:NSURLErrorDomain] && error.code == NSURLErrorCancelled) return;
  [self showStatus:[NSString stringWithFormat:@"Could not open Ovis: %@", error.localizedDescription]];
}

- (void)webViewWebContentProcessDidTerminate:(WKWebView *)webView { [webView reload]; }

// MARK: page UI the web view does not do by itself

- (WKWebView *)webView:(WKWebView *)webView createWebViewWithConfiguration:(WKWebViewConfiguration *)configuration
    forNavigationAction:(WKNavigationAction *)action windowFeatures:(WKWindowFeatures *)features {
  NSURL *url = action.request.URL;
  if ([url.host isEqualToString:webView.URL.host]) [webView loadRequest:action.request];
  else if (url) [UIApplication.sharedApplication openURL:url options:@{} completionHandler:nil];
  return nil;
}

- (void)webView:(WKWebView *)webView runJavaScriptAlertPanelWithMessage:(NSString *)message initiatedByFrame:(WKFrameInfo *)frame
    completionHandler:(void (^)(void))completionHandler {
  UIAlertController *alert = [UIAlertController alertControllerWithTitle:nil message:message preferredStyle:UIAlertControllerStyleAlert];
  [alert addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) { completionHandler(); }]];
  if (self.presentedViewController) completionHandler(); else [self presentViewController:alert animated:YES completion:nil];
}

- (void)webView:(WKWebView *)webView runJavaScriptConfirmPanelWithMessage:(NSString *)message initiatedByFrame:(WKFrameInfo *)frame
    completionHandler:(void (^)(BOOL))completionHandler {
  UIAlertController *alert = [UIAlertController alertControllerWithTitle:nil message:message preferredStyle:UIAlertControllerStyleAlert];
  [alert addAction:[UIAlertAction actionWithTitle:@"Cancel" style:UIAlertActionStyleCancel handler:^(UIAlertAction *a) { completionHandler(NO); }]];
  [alert addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) { completionHandler(YES); }]];
  if (self.presentedViewController) completionHandler(NO); else [self presentViewController:alert animated:YES completion:nil];
}

- (void)webView:(WKWebView *)webView runJavaScriptTextInputPanelWithPrompt:(NSString *)prompt defaultText:(NSString *)text
    initiatedByFrame:(WKFrameInfo *)frame completionHandler:(void (^)(NSString *))completionHandler {
  UIAlertController *alert = [UIAlertController alertControllerWithTitle:nil message:prompt preferredStyle:UIAlertControllerStyleAlert];
  [alert addTextFieldWithConfigurationHandler:^(UITextField *field) { field.text = text; }];
  [alert addAction:[UIAlertAction actionWithTitle:@"Cancel" style:UIAlertActionStyleCancel handler:^(UIAlertAction *a) { completionHandler(nil); }]];
  [alert addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
    completionHandler(alert.textFields.firstObject.text);
  }]];
  if (self.presentedViewController) completionHandler(nil); else [self presentViewController:alert animated:YES completion:nil];
}

// The page's own recognizer (Apple's, models.json engine "webkit") asks for the microphone here: the tunnel's page gets
// it without WebKit's prompt on every launch; iOS still asks once for the app.
- (void)webView:(WKWebView *)webView requestMediaCapturePermissionForOrigin:(WKSecurityOrigin *)origin
    initiatedByFrame:(WKFrameInfo *)frame type:(WKMediaCaptureType)type decisionHandler:(void (^)(WKPermissionDecision))decisionHandler {
  BOOL ours = type == WKMediaCaptureTypeMicrophone && [origin.host isEqualToString:@"127.0.0.1"] && origin.port == kOvisPort;
  decisionHandler(ours ? WKPermissionDecisionGrant : WKPermissionDecisionPrompt);
}

// MARK: dictation (typhoon-speech.js is the page side)

- (void)emit:(int)take event:(NSString *)name data:(NSString *)data {
  NSString *js = [NSString stringWithFormat:@"window.__typhoon && window.__typhoon(%d, \"%@\", %@)", take, name, data ? jsonText(data) : @"null"];
  dispatch_async(dispatch_get_main_queue(), ^{ [self->_web evaluateJavaScript:js completionHandler:nil]; });
}

- (void)userContentController:(WKUserContentController *)controller didReceiveScriptMessage:(WKScriptMessage *)message {
  NSDictionary *body = message.body;
  if (![body isKindOfClass:NSDictionary.class]) return;
  NSString *cmd = body[@"cmd"];
  if ([cmd isEqual:@"menu"]) {
    if ([body[@"items"] isKindOfClass:NSArray.class]) [self showModelMenu:body[@"items"]];
    return;
  }
  if (![body[@"id"] isKindOfClass:NSNumber.class]) return;
  int take = [body[@"id"] intValue];
  if ([cmd isEqual:@"start"]) [self startTake:take model:body[@"model"]];
  else if ([cmd isEqual:@"stop"]) [self finishTake:take decode:YES];
  else if ([cmd isEqual:@"abort"]) [self finishTake:take decode:NO];
}

- (void)startTake:(int)take model:(NSString *)modelId {
  NSDictionary *model = nil;
  for (NSDictionary *m in _models) if ([m[@"id"] isEqual:modelId] && [m[@"engine"] isEqual:@"sherpa"]) model = m;
  if (_take || !model) {  // one take at a time, and only a model this app runs
    [self emit:take event:@"error" data:_take ? @"aborted" : @"language-not-supported"];
    [self emit:take event:@"end" data:nil];
    return;
  }
  _take = take;
  _takeModel = model;
  dispatch_async(_asr, ^{  // load while the user speaks; also cancels a pending idle free
    self->_idleToken++;
    [self useModel:model];
  });
  [AVAudioSession.sharedInstance requestRecordPermission:^(BOOL granted) {
    dispatch_async(dispatch_get_main_queue(), ^{
      if (self->_take != take) return;  // aborted while iOS asked
      NSString *error = granted ? [self beginRecording] : @"not-allowed";
      if (error) [self failTake:error];
    });
  }];
}

- (NSString *)beginRecording {
  AVAudioSession *session = AVAudioSession.sharedInstance;
  NSError *error = nil;
  if (![session setCategory:AVAudioSessionCategoryPlayAndRecord mode:AVAudioSessionModeMeasurement
                    options:AVAudioSessionCategoryOptionDefaultToSpeaker | AVAudioSessionCategoryOptionAllowBluetooth error:&error] ||
      ![session setActive:YES error:&error])
    return @"audio-capture";
  _engine = [AVAudioEngine new];
  AVAudioInputNode *input = _engine.inputNode;
  AVAudioFormat *source = [input outputFormatForBus:0];
  if (source.sampleRate <= 0 || source.channelCount == 0) return @"audio-capture";
  AVAudioFormat *target = [[AVAudioFormat alloc] initWithCommonFormat:AVAudioPCMFormatFloat32 sampleRate:kRate channels:1 interleaved:NO];
  AVAudioConverter *converter = [[AVAudioConverter alloc] initFromFormat:source toFormat:target];
  if (!converter) return @"audio-capture";
  NSMutableData *samples = [NSMutableData data];
  _samples = samples;
  int take = _take;
  __block BOOL heard = NO;
  __weak Shell *weakSelf = self;
  [input installTapOnBus:0 bufferSize:4096 format:source block:^(AVAudioPCMBuffer *buffer, AVAudioTime *when) {
    AVAudioFrameCount capacity = (AVAudioFrameCount)(buffer.frameLength * kRate / source.sampleRate) + 64;
    AVAudioPCMBuffer *out = [[AVAudioPCMBuffer alloc] initWithPCMFormat:target frameCapacity:capacity];
    __block BOOL fed = NO;
    // NoDataNow (not EndOfStream) keeps the resampler's state between taps
    [converter convertToBuffer:out error:nil withInputFromBlock:^AVAudioBuffer *(AVAudioPacketCount n, AVAudioConverterInputStatus *status) {
      if (fed) { *status = AVAudioConverterInputStatus_NoDataNow; return nil; }
      fed = YES;
      *status = AVAudioConverterInputStatus_HaveData;
      return buffer;
    }];
    @synchronized(samples) { [samples appendBytes:out.floatChannelData[0] length:out.frameLength * sizeof(float)]; }
    if (!heard) { heard = YES; [weakSelf emit:take event:@"audiostart" data:nil]; }
  }];
  [_engine prepare];
  return [_engine startAndReturnError:&error] ? nil : @"audio-capture";
}

- (void)stopRecording {
  if (!_engine) return;
  [_engine.inputNode removeTapOnBus:0];
  [_engine stop];
  _engine = nil;
  [AVAudioSession.sharedInstance setActive:NO withOptions:AVAudioSessionSetActiveOptionNotifyOthersOnDeactivation error:nil];
}

- (void)failTake:(NSString *)code {
  int take = _take;
  [self stopRecording];
  _take = 0;
  _samples = nil;
  [self emit:take event:@"error" data:code];
  [self emit:take event:@"end" data:nil];
  dispatch_async(_asr, ^{ [self scheduleFree]; });
}

- (void)finishTake:(int)take decode:(BOOL)wanted {
  if (take != _take) return;
  NSDictionary *model = _takeModel;
  [self stopRecording];
  _take = 0;
  NSMutableData *samples = _samples;
  _samples = nil;
  NSData *pcm = nil;
  if (wanted && samples) @synchronized(samples) { pcm = [samples copy]; }
  dispatch_async(_asr, ^{
    if (pcm) {
      NSString *text = [self transcribe:pcm model:model];
      if (!text) [self emit:take event:@"error" data:@"model-failed"];  // Ovis shows its generic provider error
      else if (text.length) [self emit:take event:@"result" data:text];
      else [self emit:take event:@"error" data:@"no-speech"];
    }
    [self emit:take event:@"end" data:nil];
    [self scheduleFree];
  });
}

// not WillResignActive: the mic permission alert and Control Center resign the app too
- (void)enteredBackground {  // iOS stops the mic in the background: keep what was said
  _backgroundAt = [NSDate date];
  if (_take) [self finishTake:_take decode:YES];
}

// on _asr: the take's model in memory, the one before it freed first
- (void)useModel:(NSDictionary *)model {
  if (_recognizer && [_loaded[@"id"] isEqual:model[@"id"]]) return;
  [self freeModel];
  _recognizer = makeRecognizer(model);
  _loaded = _recognizer ? model : nil;
}

// on _asr
- (NSString *)transcribe:(NSData *)pcm model:(NSDictionary *)model {
  [self useModel:model];
  if (!_recognizer) return nil;
  const float *s = pcm.bytes;
  int32_t n = (int32_t)(pcm.length / sizeof(float));
  if (n < kRate * 0.3) return @"";
  NSMutableArray *parts = [NSMutableArray array];
  int32_t chunk = ([model[@"chunkSeconds"] intValue] ?: kChunkSeconds) * (int32_t)kRate;
  for (int32_t at = 0; at < n; at += chunk) {
    NSString *t = decode(_recognizer, s + at, MIN(chunk, n - at));
    if (t.length) [parts addObject:t];
  }
  return [[parts componentsJoinedByString:@" "] stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
}

// on _asr
- (void)scheduleFree {
  NSUInteger token = ++_idleToken;
  dispatch_after(dispatch_time(DISPATCH_TIME_NOW, kIdleFreeSeconds * NSEC_PER_SEC), _asr, ^{
    if (token != self->_idleToken) return;
    [self freeModel];
  });
}

// on _asr
- (void)freeModel {
  if (!_recognizer) return;
  SherpaOnnxDestroyOfflineRecognizer(_recognizer);
  _recognizer = NULL;
  _loaded = nil;
}

- (void)didReceiveMemoryWarning {
  [super didReceiveMemoryWarning];
  if (!_take) dispatch_async(_asr, ^{ [self freeModel]; });
}

@end

@interface AppDelegate : UIResponder <UIApplicationDelegate>
@property(strong, nonatomic) UIWindow *window;
@end

@implementation AppDelegate
- (BOOL)application:(UIApplication *)application didFinishLaunchingWithOptions:(NSDictionary *)options {
  self.window = [[UIWindow alloc] initWithFrame:UIScreen.mainScreen.bounds];
  self.window.rootViewController = [Shell new];
  [self.window makeKeyAndVisible];
  return YES;
}
@end

int main(int argc, char *argv[]) {
  @autoreleasepool {
    return UIApplicationMain(argc, argv, nil, NSStringFromClass(AppDelegate.class));
  }
}
