// The dictation half of ios-shell's main.m, as it was there; the SSH half is the app's own (OvisSshCore).
#import "OvisSpeech.h"
#import <AVFoundation/AVFoundation.h>
#import <UIKit/UIKit.h>
#include "sherpa-onnx/c-api/c-api.h"

static const double kRate = 16000;
// Long takes decode in pieces of a model's "chunkSeconds", default 30, which bounds the encoder's memory. Whisper
// needs less: sherpa cuts its input at 29.5 s and fits up to 10 s of tail padding inside 30 s to find the end.
static const int32_t kChunkSeconds = 30;
static const int64_t kIdleFreeSeconds = 120;
static NSString *const kLastModelKey = @"OvisSpeech.lastModel";  // the model holds ~0.3-0.9 GB: drop it when dictation pauses

static NSString *resourcesPath(void) { return [SWIFTPM_MODULE_BUNDLE pathForResource:@"Resources" ofType:nil]; }

static NSString *modelDir(NSDictionary *model) {
  return [[resourcesPath() stringByAppendingPathComponent:@"model"] stringByAppendingPathComponent:model[@"id"]];
}

// One models.json entry (engine "sherpa") as a recognizer; its files sit in the bundle's model/<id>/.
static const SherpaOnnxOfflineRecognizer *makeRecognizer(NSDictionary *model) {
  NSString *dir = modelDir(model);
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

// The models.json entries this build can run: a sherpa model whose files were fetched (fetch.sh), and the rest
// (engine "webkit"); download-only keys dropped.
static NSArray<NSDictionary *> *loadModels(void) {
  NSData *registry = [NSData dataWithContentsOfFile:[resourcesPath() stringByAppendingPathComponent:@"models.json"]];
  NSArray *all = registry ? [NSJSONSerialization JSONObjectWithData:registry options:0 error:nil] : nil;
  if (![all isKindOfClass:NSArray.class]) return @[];
  NSMutableArray *models = [NSMutableArray array];
  for (NSDictionary *m in all) {
    if (![m isKindOfClass:NSDictionary.class] || ![m[@"id"] isKindOfClass:NSString.class]) continue;
    if ([m[@"engine"] isEqual:@"sherpa"]) {
      BOOL present = YES;
      for (NSString *f in [m[@"files"] allValues])
        present = present && [NSFileManager.defaultManager fileExistsAtPath:[modelDir(m) stringByAppendingPathComponent:f]];
      if (!present) continue;
    }
    NSMutableDictionary *entry = [m mutableCopy];
    [entry removeObjectsForKeys:@[ @"hf", @"revision", @"sha256" ]];
    [models addObject:entry];
  }
  return models;
}

static NSString *originOf(NSURL *url) {
  return url.host ? [NSString stringWithFormat:@"%@://%@:%@", url.scheme, url.host, url.port ?: @0] : nil;
}

@interface OvisWebTake : NSObject
@property (nonatomic, weak) WKWebView *web;
@property (nonatomic, copy) NSString *origin;
@property (nonatomic, copy) NSString *document;
@property (nonatomic) int number;
@property (nonatomic, strong) NSDictionary *model;
@end

@implementation OvisWebTake
@end

@interface OvisSpeech () <WKScriptMessageHandler>
@end

@implementation OvisSpeech {
  AVAudioEngine *_engine;
  NSMutableData *_samples;   // the take's 16 kHz mono float32, appended on the audio thread
  OvisWebTake *_take;        // main thread only; callbacks retain the take they belong to
  BOOL _tapInstalled;
  dispatch_queue_t _asr;     // serial: every use of _recognizer, _loaded and _idleToken
  const SherpaOnnxOfflineRecognizer *_recognizer;
  NSDictionary *_loaded;     // the models.json entry _recognizer was made from: one model in memory at a time
  NSUInteger _idleToken;
  NSArray<NSDictionary *> *_models;
}

+ (OvisSpeech *)shared {
  static OvisSpeech *one;
  static dispatch_once_t once;
  dispatch_once(&once, ^{ one = [OvisSpeech new]; });
  return one;
}

- (instancetype)init {
  if (!(self = [super init])) return nil;
  _asr = dispatch_queue_create("typhoon", DISPATCH_QUEUE_SERIAL);
  _models = loadModels();
  NSNotificationCenter *center = NSNotificationCenter.defaultCenter;
  [center addObserver:self selector:@selector(enteredBackground) name:UIApplicationDidEnterBackgroundNotification object:nil];
  [center addObserver:self selector:@selector(memoryWarning) name:UIApplicationDidReceiveMemoryWarningNotification object:nil];
  return self;
}

- (void)attachTo:(WKWebView *)webView {
  WKUserContentController *controller = webView.configuration.userContentController;
  NSString *setup = [NSString stringWithFormat:@"window.__stt = { models: %@ };", jsonText(_models)];
  NSString *js = [NSString stringWithContentsOfFile:[resourcesPath() stringByAppendingPathComponent:@"typhoon-speech.js"]
                                           encoding:NSUTF8StringEncoding error:nil];
  if (!js) return;
  for (NSString *source in @[ setup, js ]) {
    [controller addUserScript:[[WKUserScript alloc] initWithSource:source
                                                     injectionTime:WKUserScriptInjectionTimeAtDocumentStart
                                                  forMainFrameOnly:YES]];
  }
  [controller removeScriptMessageHandlerForName:@"typhoon"];
  [controller addScriptMessageHandler:self name:@"typhoon"];
}

// MARK: speech model menu (typhoon-speech.js builds the rows and keeps the choice)

- (void)showModelMenu:(NSArray *)items in:(WKWebView *)web {
  UIResponder *responder = web;
  while (responder && ![responder isKindOfClass:UIViewController.class]) responder = responder.nextResponder;
  UIViewController *host = (UIViewController *)responder;
  if (!host || host.presentedViewController) return;
  [[[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleMedium] impactOccurred];
  UIAlertController *sheet = [UIAlertController alertControllerWithTitle:@"Speech model"
                                                                 message:@"Hold the mic to open this. Auto follows Ovis's Dictation language and uses the model you last picked for it."
                                                          preferredStyle:UIAlertControllerStyleActionSheet];
  __weak WKWebView *weakWeb = web;
  for (NSDictionary *item in items) {
    if (![item isKindOfClass:NSDictionary.class] || ![item[@"id"] isKindOfClass:NSString.class] || ![item[@"title"] isKindOfClass:NSString.class]) continue;
    NSString *js = [NSString stringWithFormat:@"window.__sttChoose && window.__sttChoose(%@)", jsonText(item[@"id"])];
    [sheet addAction:[UIAlertAction actionWithTitle:item[@"title"] style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
      [weakWeb evaluateJavaScript:js completionHandler:nil];
    }]];
  }
  [sheet addAction:[UIAlertAction actionWithTitle:@"Cancel" style:UIAlertActionStyleCancel handler:nil]];
  sheet.popoverPresentationController.sourceView = host.view;  // iPad shows an action sheet as a popover
  sheet.popoverPresentationController.sourceRect = CGRectMake(CGRectGetMidX(host.view.bounds), CGRectGetMaxY(host.view.bounds) - 80, 1, 1);
  [host presentViewController:sheet animated:YES completion:nil];
}

// MARK: dictation (typhoon-speech.js is the page side)

// Only to the page that started the take: a take's text never reaches a page the web view moved on to.
- (void)emit:(OvisWebTake *)take event:(NSString *)name data:(NSString *)data {
  NSString *js = [NSString stringWithFormat:@"window.__typhoon && window.__typhoon(%@, %d, \"%@\", %@)",
                                            jsonText(take.document), take.number, name, data ? jsonText(data) : @"null"];
  dispatch_async(dispatch_get_main_queue(), ^{
    WKWebView *web = take.web;
    if (web && [originOf(web.URL) isEqual:take.origin]) [web evaluateJavaScript:js completionHandler:nil];
  });
}

- (void)userContentController:(WKUserContentController *)controller didReceiveScriptMessage:(WKScriptMessage *)message {
  if (!message.frameInfo.isMainFrame || !message.webView) return;
  NSDictionary *body = message.body;
  if (![body isKindOfClass:NSDictionary.class]) return;
  NSString *cmd = body[@"cmd"];
  if ([cmd isEqual:@"menu"]) {
    if ([body[@"items"] isKindOfClass:NSArray.class]) [self showModelMenu:body[@"items"] in:message.webView];
    return;
  }
  NSString *document = body[@"document"];
  if (![body[@"id"] isKindOfClass:NSNumber.class] || ![document isKindOfClass:NSString.class] ||
      !document.length || document.length > 64) return;
  int number = [body[@"id"] intValue];
  if (number <= 0) return;
  if ([cmd isEqual:@"start"]) {
    OvisWebTake *take = [OvisWebTake new];
    take.number = number;
    take.document = document;
    take.web = message.webView;
    take.origin = originOf(message.frameInfo.request.URL);
    if (take.origin.length) [self startTake:take model:body[@"model"]];
  } else if (message.webView == _take.web && number == _take.number && [document isEqual:_take.document]) {
    if ([cmd isEqual:@"stop"]) [self finishTake:YES];
    else if ([cmd isEqual:@"abort"]) [self finishTake:NO];
  }
}

- (void)startTake:(OvisWebTake *)take model:(NSString *)modelId {
  NSDictionary *model = nil;
  for (NSDictionary *m in _models) if ([m[@"id"] isEqual:modelId] && [m[@"engine"] isEqual:@"sherpa"]) model = m;
  if (_take || !model) {  // one take at a time, and only a model this app runs
    [self emit:take event:@"error" data:_take ? @"aborted" : @"language-not-supported"];
    [self emit:take event:@"end" data:nil];
    return;
  }
  take.model = model;
  _take = take;
  [NSUserDefaults.standardUserDefaults setObject:modelId forKey:kLastModelKey];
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
  OvisWebTake *take = _take;
  __block BOOL heard = NO;
  __weak OvisSpeech *weakSelf = self;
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
  _tapInstalled = YES;
  [_engine prepare];
  return [_engine startAndReturnError:&error] ? nil : @"audio-capture";
}

- (void)stopRecording {
  if (!_engine) return;
  if (_tapInstalled) [_engine.inputNode removeTapOnBus:0];
  _tapInstalled = NO;
  [_engine stop];
  _engine = nil;
  [AVAudioSession.sharedInstance setActive:NO withOptions:AVAudioSessionSetActiveOptionNotifyOthersOnDeactivation error:nil];
}

- (void)failTake:(NSString *)code {
  OvisWebTake *take = _take;
  [self stopRecording];
  _take = nil;
  _samples = nil;
  [self emit:take event:@"error" data:code];
  [self emit:take event:@"end" data:nil];
  dispatch_async(_asr, ^{ [self scheduleFree]; });
}

- (void)finishTake:(BOOL)wanted {
  OvisWebTake *take = _take;
  if (!take) return;
  [self stopRecording];
  _take = nil;
  NSMutableData *samples = _samples;
  _samples = nil;
  NSData *pcm = nil;
  if (wanted && samples) @synchronized(samples) { pcm = [samples copy]; }
  dispatch_async(_asr, ^{
    if (pcm) {
      NSString *text = [self transcribe:pcm model:take.model shouldContinue:^BOOL { return YES; }];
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
  [self finishTake:YES];
}

- (void)memoryWarning {
  if (!_take) dispatch_async(_asr, ^{ [self freeModel]; });
}

// MARK: the watch's dictation: a file it recorded, decoded here

- (NSArray<NSDictionary *> *)localModels {
  NSMutableArray *list = [NSMutableArray array];
  for (NSDictionary *m in _models)
    if ([m[@"engine"] isEqual:@"sherpa"]) [list addObject:@{@"id": m[@"id"], @"name": m[@"name"] ?: m[@"id"], @"badge": m[@"badge"] ?: @""}];
  return list;
}

- (NSString *)lastModel { return [NSUserDefaults.standardUserDefaults stringForKey:kLastModelKey]; }

// 16 kHz mono float32, as a take records it
static NSData *readPcm(NSURL *url) {
  AVAudioFile *file = [[AVAudioFile alloc] initForReading:url error:nil];
  if (!file) return nil;
  AVAudioFormat *source = file.processingFormat;
  // Recordings are limited to 30 s on the Watch; reject an unexpected file before allocating for it.
  if (source.sampleRate < 8000 || source.sampleRate > 48000 || source.channelCount != 1 ||
      file.length <= 0 || file.length > 32 * source.sampleRate) return nil;
  AVAudioFormat *target = [[AVAudioFormat alloc] initWithCommonFormat:AVAudioPCMFormatFloat32 sampleRate:kRate channels:1 interleaved:NO];
  AVAudioConverter *converter = [[AVAudioConverter alloc] initFromFormat:source toFormat:target];
  AVAudioPCMBuffer *all = [[AVAudioPCMBuffer alloc] initWithPCMFormat:source frameCapacity:(AVAudioFrameCount)file.length];
  if (!converter || !all || ![file readIntoBuffer:all error:nil]) return nil;
  AVAudioPCMBuffer *out = [[AVAudioPCMBuffer alloc] initWithPCMFormat:target
                                                        frameCapacity:(AVAudioFrameCount)(all.frameLength * kRate / source.sampleRate) + 1024];
  __block BOOL fed = NO;
  NSError *error = nil;
  [converter convertToBuffer:out error:&error withInputFromBlock:^AVAudioBuffer *(AVAudioPacketCount n, AVAudioConverterInputStatus *status) {
    if (fed) { *status = AVAudioConverterInputStatus_EndOfStream; return nil; }
    fed = YES;
    *status = AVAudioConverterInputStatus_HaveData;
    return all;
  }];
  if (error) return nil;
  return [NSData dataWithBytes:out.floatChannelData[0] length:out.frameLength * sizeof(float)];
}

- (void)transcribeFile:(NSURL *)url model:(NSString *)modelId shouldContinue:(BOOL (^)(void))shouldContinue
                  done:(void (^)(NSString *, NSString *))done {
  NSString *wanted = modelId.length ? modelId : self.lastModel;
  NSDictionary *model = nil;
  for (NSDictionary *m in _models) if ([m[@"engine"] isEqual:@"sherpa"] && [m[@"id"] isEqual:wanted]) model = m;
  for (NSDictionary *m in _models) if (!model && [m[@"engine"] isEqual:@"sherpa"]) model = m;
  if (!model) { done(nil, @"no-model"); return; }
  dispatch_async(_asr, ^{
    if (!shouldContinue()) { done(nil, @"cancelled"); return; }
    self->_idleToken++;  // a pending free must not drop the model mid-decode
    NSData *pcm = readPcm(url);
    NSString *text = pcm && shouldContinue() ? [self transcribe:pcm model:model shouldContinue:shouldContinue] : nil;
    if (!shouldContinue()) {
      [self freeModel];
      done(nil, @"cancelled");
      return;
    }
    [self scheduleFree];
    if (!pcm) done(nil, @"audio");
    else if (!text) done(nil, @"model-failed");
    else if (!text.length) done(nil, @"no-speech");
    else done(text, nil);
  });
}

// on _asr: the take's model in memory, the one before it freed first
- (void)useModel:(NSDictionary *)model {
  if (_recognizer && [_loaded[@"id"] isEqual:model[@"id"]]) return;
  [self freeModel];
  _recognizer = makeRecognizer(model);
  _loaded = _recognizer ? model : nil;
}

// on _asr
- (NSString *)transcribe:(NSData *)pcm model:(NSDictionary *)model shouldContinue:(BOOL (^)(void))shouldContinue {
  if (!shouldContinue()) return nil;
  [self useModel:model];
  if (!_recognizer) return nil;
  const float *s = pcm.bytes;
  int32_t n = (int32_t)(pcm.length / sizeof(float));
  if (n < kRate * 0.3) return @"";
  NSMutableArray *parts = [NSMutableArray array];
  int32_t chunk = ([model[@"chunkSeconds"] intValue] ?: kChunkSeconds) * (int32_t)kRate;
  for (int32_t at = 0; at < n; at += chunk) {
    if (!shouldContinue()) return nil;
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

@end
